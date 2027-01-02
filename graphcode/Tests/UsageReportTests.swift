import Foundation
import Testing

@testable import GraphcodeKit
@testable import graphcode

@Suite
struct UsageReportTests {
  private static let worker = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Tools/usage-worker")

  private static func report(
    _ created: [CLISessionBackendKind: Int] = [.claudeCode: 3, .codex: 1]
  ) -> UsageReport {
    UsageReport(
      v: "0.1.94-beta1", os: "macos-26", channel: .beta, firstThisWeek: true,
      firstThisMonth: false, created: UsageReport.Created(created))
  }

  private static func object(_ report: UsageReport) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: report.json()) as? [String: Any])
  }

  /// A new key here needs the user's word first, then a new notice, a new public page and a
  /// new Worker. Do not just add it to the list.
  @Test
  func theReportHasExactlyTheAgreedKeys() throws {
    let everyBackend = Dictionary(
      uniqueKeysWithValues: CLISessionBackendKind.allCases.map { ($0, 1) })
    let encoded = try Self.object(Self.report(everyBackend))
    #expect(
      Set(encoded.keys) == ["v", "os", "channel", "firstThisWeek", "firstThisMonth", "created"])
    let created = try #require(encoded["created"] as? [String: Any])
    #expect(Set(created.keys) == Set(CLISessionBackendKind.allCases.map(\.rawValue)))
    #expect(created.values.allSatisfy { $0 is Int })
  }

  @Test
  func theNoticeNamesEveryKeyAndNoOther() throws {
    #expect(
      Set(UsageCountsText.fields.map(\.name)) == Set(try Self.object(Self.report()).keys))
  }

  /// The Worker's own tests read the same file.
  @Test
  func theWorkersExampleIsWhatTheAppSends() throws {
    let example = try String(
      contentsOf: Self.worker.appendingPathComponent("test/report.json"), encoding: .utf8)
    #expect(
      String(decoding: try Self.report().json(), as: UTF8.self)
        == example.trimmingCharacters(in: .newlines))
  }

  @Test
  func theWorkerKnowsEveryBackendAndTheSameCap() throws {
    let source = try String(
      contentsOf: Self.worker.appendingPathComponent("src/report.js"), encoding: .utf8)
    let list = try #require(source.firstMatch(of: /BACKENDS = \[([^\]]*)\]/)).1
    let known = Set(list.matches(of: /"([A-Za-z]+)"/).map { String($0.1) })
    #expect(known == Set(CLISessionBackendKind.allCases.map(\.rawValue)))
    #expect(source.contains("MAX_LOOPS_PER_BACKEND = \(UsageReport.Created.limit);"))
  }

  @Test
  func aCountIsCappedAndAZeroIsLeftOut() throws {
    let created = try #require(
      try Self.object(Self.report([.codex: 5000, .pi: 0]))["created"] as? [String: Int])
    #expect(created == ["codex": UsageReport.Created.limit])
  }

  @Test
  func aRequestNamesNeitherTheSystemBuildNorTheLanguages() throws {
    let request = UsageReporter.request(
      to: URL(string: "https://usage.example/v1/report")!, body: Data())
    #expect(
      request.allHTTPHeaderFields == [
        "Content-Type": "application/json", "User-Agent": "GraphCode", "Accept-Language": "en",
      ])
  }

  @Test(arguments: [
    ("2026-12-27T23:59:59Z", "2026-12-27", "2026-W52", "2026-12"),
    ("2026-12-28T00:00:00Z", "2026-12-28", "2026-W53", "2026-12"),
    ("2027-01-01T12:00:00Z", "2027-01-01", "2026-W53", "2027-01"),
    ("2027-01-04T00:00:00Z", "2027-01-04", "2027-W01", "2027-01"),
  ])
  func periodsAreUTCDaysISOWeeksAndMonths(
    date: String, day: String, week: String, month: String
  ) throws {
    let period = UsagePeriod(try Date(date, strategy: .iso8601))
    #expect([period.day, period.week, period.month] == [day, week, month])
  }

  @Test
  func onlyAPlainVersionIsReported() {
    #expect(UsageReporter.isReportable(version: "0.1.93"))
    #expect(UsageReporter.isReportable(version: "0.1.93-beta12"))
    for version in ["0", "0.1.93-mine", "0.1.93 beta", "0.1.93\n", "dev"] {
      #expect(!UsageReporter.isReportable(version: version))
    }
  }
}

@Suite
struct UsageConsentTests {
  @Test
  func theNoticeIsAskedOnceAndAgainOnlyWhenWhatIsSentChanges() {
    let old = UsageConsent.currentNotice - 1
    #expect(UsageConsent.needsNotice(nil))
    #expect(!UsageConsent.needsNotice(UsageConsent(isOn: true)))
    #expect(!UsageConsent.needsNotice(UsageConsent(isOn: false)))
    #expect(UsageConsent.needsNotice(UsageConsent(answeredNotice: old, isOn: true)))
    #expect(!UsageConsent.needsNotice(UsageConsent(answeredNotice: old, isOn: false)))
    #expect(!UsageConsent(answeredNotice: old, isOn: true).allowsCounts)
  }

  @Test
  func theEnvironmentTurnsItOff() {
    let key = UsageBlock.environmentKey
    for value in ["0", "off", "false", "no", "OFF", "nope"] {
      #expect(UsageBlock.block(in: [key: value]) == .environment(key))
    }
    for value in ["", "1", "on", "TRUE"] { #expect(UsageBlock.block(in: [key: value]) == nil) }
    #expect(UsageBlock.block(in: ["DO_NOT_TRACK": "1"]) == .environment("DO_NOT_TRACK"))
    #expect(UsageBlock.block(in: ["DO_NOT_TRACK": "0"]) == nil)
    #expect(UsageBlock.block(in: [:]) == nil)
  }

  @Test
  func testsAndCINeverCountOrSend() {
    #expect(UsageBlock.block(in: ["CI": "true"]) == .testRun)
    #expect(UsageBlock.block(in: ["XCTestConfigurationFilePath": ""]) == .testRun)
    #expect(UsageBlock.current != nil)
  }

  @Test
  func nothingIsOfferedBeforeTheWorkerIsDeployed() {
    #expect(UsageReporter.liveEndpoint == nil)
  }
}
