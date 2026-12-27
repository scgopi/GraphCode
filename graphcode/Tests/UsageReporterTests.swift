import Dependencies
import Foundation
import GraphcodeKit
import Testing

@testable import graphcode

@Suite
struct UsageReporterTests {
  /// A throwaway home with two workspaces, and a server that answers what it is told to.
  private final class Rig: Sendable {
    let home: URL
    let work: URL
    let sent = LockIsolated<[[String: Any]]>([])
    let answer = LockIsolated<Result<Int, URLError>>(.success(204))
    let now = LockIsolated(Date(timeIntervalSince1970: 1_798_372_800))  // Sun 2026-12-27, noon
    let duringSend = LockIsolated<(@Sendable () async -> Void)?>(nil)

    init(isOn: Bool? = true) throws {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("usage-\(UUID().uuidString)")
      home = root.appendingPathComponent(".graphcode")
      work = root.appendingPathComponent(".graphcode-work")
      for directory in [home, work] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      }
      if let isOn { try UsageConsent(isOn: isOn).save(to: home) }
    }

    deinit { try? FileManager.default.removeItem(at: home.deletingLastPathComponent()) }

    func reporter(isBlocked: Bool = false, endpoint: String? = "https://usage.example/v1/report")
      -> UsageReporter
    {
      UsageReporter(
        endpoint: endpoint.flatMap(URL.init(string:)), isBlocked: isBlocked, home: home,
        workspaces: { [home, work] in [home, work] }, version: "0.1.94", os: "macos-26",
        channel: { .stable }, now: { [now] in now.value },
        send: { [sent, answer, duringSend] request in
          let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data())
          sent.withValue { $0.append(body as? [String: Any] ?? [:]) }
          await duringSend.value?()
          return try answer.value.get()
        })
    }

    func count(_ backends: [CLISessionBackendKind], in directory: URL? = nil) {
      let home = home
      let counter = UsageCounter(directory: directory ?? home) {
        UsageConsent.load(from: home)?.allowsCounts == true
      }
      counter.created(backends)
      counter.flush()
    }

    func advance(hours: Double) { now.withValue { $0 += hours * 3600 } }

    var created: [[String: Int]] { sent.value.map { $0["created"] as? [String: Int] ?? [:] } }
    func flags(_ name: String) -> [Bool] { sent.value.compactMap { $0[name] as? Bool } }
  }

  @Test
  func anAppLeftOpenReportsOncePerUTCDay() async throws {
    let rig = try Rig()
    for _ in 0..<72 {
      _ = await rig.reporter().reportIfDue()
      rig.advance(hours: 1)
    }
    // From noon on Sunday until noon on Wednesday.
    #expect(rig.sent.value.count == 4)
    #expect(rig.flags("firstThisWeek") == [true, true, false, false])
    #expect(rig.flags("firstThisMonth") == [true, false, false, false])
  }

  @Test
  func theWorkspacesOfOneMacAreOneInstall() async throws {
    let rig = try Rig()
    rig.count([.claudeCode, .codex])
    rig.count([.codex], in: rig.work)
    async let first = rig.reporter().reportIfDue()
    async let second = rig.reporter().reportIfDue()
    _ = await (first, second)
    _ = await rig.reporter().reportIfDue()
    #expect(rig.created == [["claudeCode": 1, "codex": 2]])
  }

  @Test
  func twoAppsAtTheSameMomentSendOne() async throws {
    let rig = try Rig()
    let other = LockIsolated<UsageReporter.Outcome?>(nil)
    rig.duringSend.setValue { [reporter = rig.reporter()] in
      if other.value == nil {
        other.setValue(.failed)
        let outcome = await reporter.reportIfDue()
        other.setValue(outcome)
      }
    }
    _ = await rig.reporter().reportIfDue()
    #expect(other.value == .busy)
    #expect(rig.sent.value.count == 1)
  }

  @Test
  func aLoopIsReportedOnce() async throws {
    let rig = try Rig()
    rig.count([.pi])
    _ = await rig.reporter().reportIfDue()
    rig.count([.pi, .nod])
    rig.advance(hours: 24)
    _ = await rig.reporter().reportIfDue()
    rig.advance(hours: 24)
    _ = await rig.reporter().reportIfDue()
    #expect(rig.created == [["pi": 1], ["pi": 1, "nod": 1], [:]])
  }

  @Test(arguments: [
    Result<Int, URLError>.failure(URLError(.notConnectedToInternet)), .success(503),
  ])
  func aReportThatWasNotCountedIsSentAgainWhole(answer: Result<Int, URLError>) async throws {
    let rig = try Rig()
    rig.count([.codex])
    rig.answer.setValue(answer)
    #expect(await rig.reporter().reportIfDue() == .failed)
    rig.count([.codex])
    rig.answer.setValue(.success(204))
    rig.advance(hours: 1)
    _ = await rig.reporter().reportIfDue()
    #expect(rig.created == [["codex": 1], ["codex": 2]])
    #expect(rig.flags("firstThisWeek") == [true, true])
  }

  @Test(arguments: [URLError.Code.timedOut, .networkConnectionLost])
  func aReportThatMayHaveBeenCountedIsNeverRepeated(code: URLError.Code) async throws {
    let rig = try Rig()
    rig.count([.codex])
    rig.answer.setValue(.failure(URLError(code)))
    #expect(await rig.reporter().reportIfDue() == .unknown)
    rig.answer.setValue(.success(204))
    rig.advance(hours: 1)
    #expect(await rig.reporter().reportIfDue() == .alreadyReported)
    rig.advance(hours: 24)
    _ = await rig.reporter().reportIfDue()
    #expect(rig.created == [["codex": 1], [:]])
  }

  /// The day is on the disk as sent while the request is under way, for a crash in between.
  @Test
  func theDayIsWrittenDownBeforeTheRequest() async throws {
    let rig = try Rig()
    let day = LockIsolated<String?>(nil)
    rig.duringSend.setValue { [home = rig.home] in day.setValue(UsageLedger.load(from: home).day) }
    _ = await rig.reporter().reportIfDue()
    #expect(day.value == "2026-12-27")
  }

  @Test
  func aRefusedReportWaitsForAnotherDay() async throws {
    let rig = try Rig()
    rig.count([.codex])
    rig.answer.setValue(.success(400))
    _ = await rig.reporter().reportIfDue()
    rig.advance(hours: 1)
    #expect(await rig.reporter().reportIfDue() == .alreadyReported)
    rig.answer.setValue(.success(204))
    rig.advance(hours: 24)
    _ = await rig.reporter().reportIfDue()
    #expect(rig.created == [["codex": 1], ["codex": 1]])
  }

  @Test(arguments: [nil, false])
  func nothingIsCountedOrSentWithoutAYes(isOn: Bool?) async throws {
    let rig = try Rig(isOn: isOn)
    rig.count([.codex])
    #expect(UsageCounts.load(from: rig.home) == nil)
    #expect(await rig.reporter().reportIfDue() == .notAllowed)
    #expect(rig.sent.value.isEmpty)
  }

  @Test
  func aBlockedAppSendsNothingAndDropsTheCounts() async throws {
    let rig = try Rig()
    rig.count([.codex], in: rig.work)
    #expect(await rig.reporter(isBlocked: true).reportIfDue() == .notAllowed)
    #expect(rig.sent.value.isEmpty)
    #expect(UsageCounts.load(from: rig.work) == nil)
  }

  @Test
  func withoutAnEndpointNothingHappens() async throws {
    let rig = try Rig()
    #expect(await rig.reporter(endpoint: nil).reportIfDue() == .inactive)
    #expect(rig.sent.value.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: UsageLedger.url(in: rig.home).path))
  }

  @Test @MainActor
  func theNoticeIsShownUntilAnsweredAndOffDropsWhatWasCounted() async throws {
    let rig = try Rig(isOn: nil)
    let model = UsageCountsModel(reporter: rig.reporter(), block: nil)
    #expect(model.needsNotice)
    #expect(!model.isOn)
    try UsageConsent(isOn: true).save(to: rig.home)
    model.reload()
    #expect(!model.needsNotice)
    #expect(model.isOn)

    rig.count([.codex], in: rig.work)
    model.answer(isOn: false)
    #expect(!model.isOn)
    #expect(!model.needsNotice)
    #expect(UsageCounts.load(from: rig.work) == nil)
    rig.count([.codex], in: rig.work)

    // Another workspace's app turned it on again; only later loops count.
    try UsageConsent(isOn: true).save(to: rig.home)
    rig.count([.pi], in: rig.work)
    _ = await rig.reporter().reportIfDue()
    #expect(rig.created == [["pi": 1]])
  }

  @Test @MainActor
  func noNoticeWithoutAnEndpointOrWhereNothingMaySend() throws {
    let rig = try Rig(isOn: nil)
    #expect(!UsageCountsModel(reporter: rig.reporter(endpoint: nil), block: nil).needsNotice)
    #expect(!UsageCountsModel(reporter: rig.reporter(), block: .debugBuild).needsNotice)
  }

  /// Off deletes the counts file. The next one starts over and must not be compared with it.
  @Test
  func aNewCountsFileIsNotComparedWithAnOldOne() async throws {
    let rig = try Rig()
    rig.count([.codex, .codex, .codex])
    _ = await rig.reporter().reportIfDue()
    UsageCounts.clear(in: rig.home)
    rig.count([.codex, .codex])
    rig.advance(hours: 24)
    _ = await rig.reporter().reportIfDue()
    #expect(rig.created == [["codex": 3], ["codex": 2]])
  }
}
